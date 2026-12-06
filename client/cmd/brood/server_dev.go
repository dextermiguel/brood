//go:build !packaged

package main

import (
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

// Source builds run from the checkout, own no installed binary, and never
// self-update; see packagedBuild in server_packaged.go.
const packagedBuild = false

// Source builds keep their state in ~/.brood-dev so a dev daemon can never
// collide with the production install's socket or mutate its agents.
const defaultStateDirName = ".brood-dev"

const (
	devLoopbackDistArgs = "-kernel inet_dist_use_interface {127,0,0,1}"
	devEpmdLoopbackEnv  = "ERL_EPMD_ADDRESS=127.0.0.1"
)

// ensureDevCookie returns the per-state-dir Erlang distribution cookie,
// creating a random 256-bit hex cookie with 0600 permissions if absent.
func ensureDevCookie(dir string) (string, error) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", fmt.Errorf("create state dir: %w", err)
	}
	cookiePath := filepath.Join(dir, "cookie")
	if data, err := os.ReadFile(cookiePath); err == nil {
		if cookie := strings.TrimSpace(string(data)); cookie != "" {
			_ = os.Chmod(cookiePath, 0o600)
			return cookie, nil
		}
	}

	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		return "", fmt.Errorf("generate erlang cookie: %w", err)
	}
	cookie := hex.EncodeToString(raw)

	tmpPath := fmt.Sprintf("%s.tmp.%d", cookiePath, os.Getpid())
	f, err := os.OpenFile(tmpPath, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return "", fmt.Errorf("create cookie file: %w", err)
	}
	if _, err := f.WriteString(cookie + "\n"); err != nil {
		_ = f.Close()
		_ = os.Remove(tmpPath)
		return "", fmt.Errorf("write cookie file: %w", err)
	}
	if err := f.Close(); err != nil {
		_ = os.Remove(tmpPath)
		return "", fmt.Errorf("close cookie file: %w", err)
	}
	if err := os.Rename(tmpPath, cookiePath); err != nil {
		_ = os.Remove(tmpPath)
		return "", fmt.Errorf("install cookie file: %w", err)
	}
	return cookie, nil
}

// backendCommand keeps source checkouts convenient: `go run` launches Mix from
// the adjacent server directory. Release builds select server_packaged.go.
//
// The dev daemon runs as a loopback-only named node with a per-state-dir 0600
// cookie so the live system is inspectable locally via `make repl` without
// exposing Erlang distribution to the network. The name carries this
// launcher's pid: a fixed name races /daemon restart, where the draining old
// node still holds the epmd registration when the new one boots. The current
// name is written to <state>/node for `make repl` to discover.
func backendCommand() (*exec.Cmd, error) {
	serverDir, err := findServerDir()
	if err != nil {
		return nil, err
	}
	dir := stateDir()
	cookie, err := ensureDevCookie(dir)
	if err != nil {
		return nil, err
	}
	name := fmt.Sprintf("brood_dev_%d", os.Getpid())
	_ = os.WriteFile(filepath.Join(dir, "node"), []byte(name+"\n"), 0o600)

	cmd := exec.Command(
		"elixir",
		"--sname", name,
		"--cookie", cookie,
		"--erl", devLoopbackDistArgs,
		"-S", "mix", "run", "--no-halt",
	)
	cmd.Dir = serverDir
	cmd.Env = append(os.Environ(), devEpmdLoopbackEnv)
	return cmd, nil
}
