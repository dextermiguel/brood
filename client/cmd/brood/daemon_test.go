package main

import (
	"fmt"
	"os/exec"
	"testing"
)

func TestDaemonSupervisorRelaunchesOnlyForRestartExitCode(t *testing.T) {
	calls := 0
	factory := func() (*exec.Cmd, error) {
		calls++
		code := 75
		if calls == 2 {
			code = 0
		}
		return exec.Command("sh", "-c", fmt.Sprintf("exit %d", code)), nil
	}

	if got := runDaemonSupervisorWith(factory); got != 0 {
		t.Fatalf("supervisor exit = %d, want 0", got)
	}
	if calls != 2 {
		t.Fatalf("factory calls = %d, want relaunch once", calls)
	}
}

func TestDaemonSupervisorDoesNotRelaunchOtherFailures(t *testing.T) {
	calls := 0
	factory := func() (*exec.Cmd, error) {
		calls++
		return exec.Command("sh", "-c", "exit 7"), nil
	}

	if got := runDaemonSupervisorWith(factory); got != 7 {
		t.Fatalf("supervisor exit = %d, want 7", got)
	}
	if calls != 1 {
		t.Fatalf("factory calls = %d, want 1", calls)
	}
}
