//go:build !packaged

package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
)

// Source builds run from the checkout, own no installed binary, and never
// self-update; see packagedBuild in server_packaged.go.
const packagedBuild = false

// Source builds keep their state in ~/.brood-dev so a dev daemon can never
// collide with the production install's socket or mutate its agents.
const defaultStateDirName = ".brood-dev"

// backendCommand keeps source checkouts convenient: `go run` launches Mix from
// the adjacent server directory. Release builds select server_packaged.go.
//
// The dev daemon runs as a named node (cookie brood_dev) so the live system
// is inspectable via `make repl`. The name carries this launcher's pid: a
// fixed name races /daemon restart, where the draining old node still holds
// the epmd registration when the new one boots. The current name is written
// to <state>/node for `make repl` to discover.
func backendCommand() (*exec.Cmd, error) {
	serverDir, err := findServerDir()
	if err != nil {
		return nil, err
	}
	name := fmt.Sprintf("brood_dev_%d", os.Getpid())
	if err := os.MkdirAll(stateDir(), 0o700); err == nil {
		_ = os.WriteFile(filepath.Join(stateDir(), "node"), []byte(name+"\n"), 0o600)
	}
	cmd := exec.Command(
		"elixir", "--sname", name, "--cookie", "brood_dev",
		"-S", "mix", "run", "--no-halt",
	)
	cmd.Dir = serverDir
	return cmd, nil
}
