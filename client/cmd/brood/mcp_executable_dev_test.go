//go:build !packaged

package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestDurableClientExecutableSurvivesSourceRemoval(t *testing.T) {
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)
	source := filepath.Join(t.TempDir(), "go-run-brood")
	if err := os.WriteFile(source, []byte("current client"), 0o700); err != nil {
		t.Fatal(err)
	}

	target, err := durableClientExecutable(source)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(source); err != nil {
		t.Fatal(err)
	}
	got, err := os.ReadFile(target)
	if err != nil {
		t.Fatalf("durable helper disappeared with source: %v", err)
	}
	if string(got) != "current client" {
		t.Fatalf("durable helper content = %q", got)
	}
	info, err := os.Stat(target)
	if err != nil || info.Mode().Perm()&0o100 == 0 {
		t.Fatalf("durable helper is not executable: info=%v err=%v", info, err)
	}
}
