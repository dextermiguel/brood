//go:build !darwin && !linux

package main

import (
	"os"
	"os/exec"
)

// execTerminal approximates exec on platforms without syscall.Exec: start the
// new terminal attached to this tty and exit once it has launched.
var execTerminal = func(path string, args, env []string) error {
	cmd := exec.Command(path, args[1:]...)
	cmd.Env = env
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	if err := cmd.Start(); err != nil {
		return err
	}
	os.Exit(0)
	return nil
}
