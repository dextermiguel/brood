package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestFindServerDirUsesBuildTimeDefaultFromSiblingRepo(t *testing.T) {
	t.Setenv("BROOD_SERVER_DIR", "")

	sibling := t.TempDir()
	server := filepath.Join(t.TempDir(), "server")
	if err := os.MkdirAll(server, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(server, "mix.exs"), []byte("defmodule Test do end\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	origWD, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Chdir(sibling); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chdir(origWD) })

	origDefault := defaultServerDir
	defaultServerDir = server
	t.Cleanup(func() { defaultServerDir = origDefault })

	got, err := findServerDir()
	if err != nil {
		t.Fatalf("findServerDir() returned error: %v", err)
	}
	if got != server {
		t.Fatalf("findServerDir() = %q, want %q", got, server)
	}

	// Explicit BROOD_SERVER_DIR still wins over defaultServerDir.
	override := filepath.Join(t.TempDir(), "custom-server")
	t.Setenv("BROOD_SERVER_DIR", override)
	got, err = findServerDir()
	if err != nil {
		t.Fatalf("findServerDir() with env returned error: %v", err)
	}
	if got != override {
		t.Fatalf("findServerDir() with env = %q, want %q", got, override)
	}
}
