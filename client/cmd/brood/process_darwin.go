//go:build darwin

package main

import (
	"os/exec"
	"syscall"
)

func configureBackendProcess(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
}
