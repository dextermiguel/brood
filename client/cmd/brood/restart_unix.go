//go:build darwin || linux

package main

import "syscall"

// execTerminal replaces this process with the restarted terminal binary. A
// variable so tests can intercept it.
var execTerminal = func(path string, args, env []string) error {
	return syscall.Exec(path, args, env)
}
