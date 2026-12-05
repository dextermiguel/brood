//go:build !packaged

package main

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
)

// durableClientExecutable preserves the current go-run client after its
// temporary build directory disappears. The detached dev daemon needs this
// executable later to serve Claude Code's stdio MCP bridge.
func durableClientExecutable(executable string) (string, error) {
	dir := filepath.Join(stateDir(), "bin")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", fmt.Errorf("create dev helper directory: %w", err)
	}
	target := filepath.Join(dir, "brood-dev")
	tmp, err := os.CreateTemp(dir, ".brood-dev-*")
	if err != nil {
		return "", fmt.Errorf("create dev helper: %w", err)
	}
	tmpPath := tmp.Name()
	defer os.Remove(tmpPath)
	source, err := os.Open(executable)
	if err != nil {
		tmp.Close()
		return "", fmt.Errorf("open current client executable: %w", err)
	}
	_, copyErr := io.Copy(tmp, source)
	closeSourceErr := source.Close()
	chmodErr := tmp.Chmod(0o700)
	closeErr := tmp.Close()
	if copyErr != nil || closeSourceErr != nil || chmodErr != nil || closeErr != nil {
		return "", fmt.Errorf("copy dev helper: %v %v %v %v", copyErr, closeSourceErr, chmodErr, closeErr)
	}
	if err := os.Rename(tmpPath, target); err != nil {
		return "", fmt.Errorf("activate dev helper: %w", err)
	}
	return target, nil
}
