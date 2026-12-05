//go:build packaged

package main

import (
	"crypto/sha256"
	_ "embed"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
)

// packagedBuild marks the release flavor: it owns an installed on-disk binary
// on the user's PATH, so it may self-update and hand its daemon supervisor to
// a staged binary.
const packagedBuild = true

// Packaged releases own the production state directory.
const defaultStateDirName = ".brood"

// serverExecutable is produced by `make package`. It is intentionally embedded
// in the Go terminal so the downloaded terminal remains a single file.
//
//go:embed internal/brood-server
var serverExecutable []byte

func backendCommand() (*exec.Cmd, error) {
	if len(serverExecutable) == 0 {
		return nil, fmt.Errorf("embedded server is empty; rebuild with make package")
	}

	cacheDir := filepath.Join(stateDir(), "bin")
	if err := os.MkdirAll(cacheDir, 0o700); err != nil {
		return nil, err
	}

	sum := sha256.Sum256(serverExecutable)
	path := filepath.Join(cacheDir, fmt.Sprintf("server-%x", sum[:8]))
	if info, err := os.Stat(path); err != nil || info.Size() != int64(len(serverExecutable)) {
		temp, err := os.CreateTemp(cacheDir, ".server-*")
		if err != nil {
			return nil, err
		}
		name := temp.Name()
		defer os.Remove(name)
		if _, err = temp.Write(serverExecutable); err == nil {
			err = temp.Chmod(0o700)
		}
		if closeErr := temp.Close(); err == nil {
			err = closeErr
		}
		if err != nil {
			return nil, err
		}
		if err := os.Rename(name, path); err != nil {
			return nil, err
		}
	}
	pruneStagedBinaries(cacheDir, "server-", path)
	// Burrito boots with `-s elixir start_cli`, which halts the VM after the
	// application starts unless `--no-halt` is passed (same as `mix run --no-halt`
	// in the development backend). Without it the process exits 0 before the
	// stdio ready event can be consumed.
	return exec.Command(path, "--no-halt"), nil
}
