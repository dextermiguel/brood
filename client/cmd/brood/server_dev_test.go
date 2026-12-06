//go:build !packaged

package main

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func TestEnsureDevCookieCreatesPrivateRandomCookieAndReusesIt(t *testing.T) {
	dir := t.TempDir()

	cookie1, err := ensureDevCookie(dir)
	if err != nil {
		t.Fatalf("ensureDevCookie first call: %v", err)
	}
	if len(cookie1) != 64 {
		t.Fatalf("expected 64-char hex cookie, got len %d (%q)", len(cookie1), cookie1)
	}
	if cookie1 == "brood_dev" {
		t.Fatalf("cookie must never be the hardcoded public value")
	}

	info, err := os.Stat(filepath.Join(dir, "cookie"))
	if err != nil {
		t.Fatalf("stat cookie file: %v", err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("expected cookie file mode 0600, got %04o", perm)
	}

	cookie2, err := ensureDevCookie(dir)
	if err != nil {
		t.Fatalf("ensureDevCookie second call: %v", err)
	}
	if cookie2 != cookie1 {
		t.Fatalf("expected cookie to be reused across calls, got %q vs %q", cookie1, cookie2)
	}

	otherDir := t.TempDir()
	otherCookie, err := ensureDevCookie(otherDir)
	if err != nil {
		t.Fatalf("ensureDevCookie other dir: %v", err)
	}
	if otherCookie == cookie1 {
		t.Fatalf("expected distinct state dirs to receive distinct random cookies")
	}
}

func TestBackendCommandUsesLoopbackDistributionAndStateCookie(t *testing.T) {
	dir := t.TempDir()
	srvDir := t.TempDir()
	if err := os.WriteFile(filepath.Join(srvDir, "mix.exs"), []byte("# stub\n"), 0o600); err != nil {
		t.Fatalf("write mix.exs stub: %v", err)
	}
	t.Setenv("BROOD_STATE_DIR", dir)
	t.Setenv("BROOD_SERVER_DIR", srvDir)

	cmd, err := backendCommand()
	if err != nil {
		t.Fatalf("backendCommand: %v", err)
	}

	cookieBytes, err := os.ReadFile(filepath.Join(dir, "cookie"))
	if err != nil {
		t.Fatalf("read generated cookie: %v", err)
	}
	cookie := strings.TrimSpace(string(cookieBytes))

	cookieIdx := slices.Index(cmd.Args, "--cookie")
	if cookieIdx < 0 || cookieIdx+1 >= len(cmd.Args) {
		t.Fatalf("expected --cookie flag in %v", cmd.Args)
	}
	if got := cmd.Args[cookieIdx+1]; got != cookie || got == "brood_dev" {
		t.Fatalf("expected --cookie %q, got %q", cookie, got)
	}

	erlIdx := slices.Index(cmd.Args, "--erl")
	if erlIdx < 0 || erlIdx+1 >= len(cmd.Args) {
		t.Fatalf("expected --erl loopback flag in %v", cmd.Args)
	}
	if !strings.Contains(cmd.Args[erlIdx+1], "inet_dist_use_interface {127,0,0,1}") {
		t.Fatalf("expected loopback inet_dist_use_interface in --erl, got %q", cmd.Args[erlIdx+1])
	}

	if !slices.Contains(cmd.Env, devEpmdLoopbackEnv) {
		t.Fatalf("expected %s in backend command env", devEpmdLoopbackEnv)
	}
}
