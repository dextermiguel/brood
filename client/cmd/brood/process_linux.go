//go:build linux

package main

import (
	"os/exec"
	"syscall"
)

// configureBackendProcess detaches the daemon from the launching terminal.
func configureBackendProcess(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
}
