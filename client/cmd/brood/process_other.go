//go:build !linux && !darwin

package main

import "os/exec"

// Platforms without Unix process groups use the default launch behavior.
func configureBackendProcess(_ *exec.Cmd) {}
