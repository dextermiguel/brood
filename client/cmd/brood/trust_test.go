package main

import (
	"bytes"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestClassifyWorkspaceRoot(t *testing.T) {
	home := "/home/someone"
	tests := []struct {
		root string
		home string
		kind folderKind
	}{
		{root: "/home/someone/dev/app", home: home, kind: folderOrdinary},
		{root: home, home: home, kind: folderHome},
		{root: home + "/", home: home, kind: folderHome},
		{root: "/", home: home, kind: folderVolumeRoot},
		{root: "C:\\", home: home, kind: folderVolumeRoot},
		{root: "D:\\", home: home, kind: folderVolumeRoot},
		{root: "C:", home: home, kind: folderVolumeRoot},
		{root: "c:/", home: home, kind: folderVolumeRoot},
		{root: "/home", home: home, kind: folderVolumeRoot},
		{root: "/Users", home: home, kind: folderVolumeRoot},
		{root: "C:\\Users", home: home, kind: folderVolumeRoot},
		{root: "C:\\home", home: home, kind: folderVolumeRoot},
		{root: "/home/someone", home: "/other", kind: folderOrdinary},
		{root: "/home/someone/dev", home: home, kind: folderOrdinary},
	}
	for _, test := range tests {
		if got := classifyWorkspaceRoot(test.root, test.home); got != test.kind {
			t.Fatalf("classifyWorkspaceRoot(%q, %q) = %v, want %v", test.root, test.home, got, test.kind)
		}
	}
}

func TestTrustedFoldersPersistReloadAndNormalize(t *testing.T) {
	dir := t.TempDir()
	store := filepath.Join(dir, "trusted-folders.json")
	root := filepath.Join(dir, "project")
	if err := os.MkdirAll(root, 0o755); err != nil {
		t.Fatal(err)
	}

	if folderIsTrusted(loadTrustedFolders(store), root) {
		t.Fatal("a missing store must not trust anything")
	}
	if err := saveTrustedFolder(store, root+"/", ""); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(store)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("trust store mode = %o, want 0600", info.Mode().Perm())
	}
	if !folderIsTrusted(loadTrustedFolders(store), root) {
		t.Fatal("persisted folder must be trusted after reload")
	}
	if !folderIsTrusted(loadTrustedFolders(store), root+"/") {
		t.Fatal("trailing slash must match the stored folder")
	}
	nested := filepath.Join(root, "nested")
	if folderIsTrusted(loadTrustedFolders(store), nested) {
		t.Fatal("trusting a folder must not trust a child")
	}
}

func TestSaveTrustedFolderRefusesDangerousRoots(t *testing.T) {
	store := filepath.Join(t.TempDir(), "trusted-folders.json")
	home := "/home/someone"
	for _, root := range []string{home, "/", "C:\\", "/Users"} {
		if err := saveTrustedFolder(store, root, home); err == nil {
			t.Fatalf("saveTrustedFolder(%q) must refuse", root)
		}
	}
	if _, err := os.Stat(store); !os.IsNotExist(err) {
		t.Fatalf("dangerous roots must not create a store, err=%v", err)
	}
}

func TestConfirmOrdinaryYesPersistsAndSecondCallIsSilent(t *testing.T) {
	dir := t.TempDir()
	store := filepath.Join(dir, "trusted-folders.json")
	root := filepath.Join(dir, "app")
	var out bytes.Buffer
	code := confirmWorkspaceTrust(&out, workspaceTrustPrompt{
		Root:        root,
		Store:       store,
		Interactive: true,
		In:          strings.NewReader("y\n"),
	})
	if code != 0 {
		t.Fatalf("accepting trust must open, got %d", code)
	}
	if !folderIsTrusted(loadTrustedFolders(store), root) {
		t.Fatal("accepting trust must persist the folder")
	}

	out.Reset()
	code = confirmWorkspaceTrust(&out, workspaceTrustPrompt{
		Root:        root,
		Store:       store,
		Interactive: true,
		In:          strings.NewReader(""),
	})
	if code != 0 {
		t.Fatalf("a remembered folder must open without a prompt, got %d", code)
	}
	if out.Len() != 0 {
		t.Fatalf("a remembered folder must print nothing, got %q", out.String())
	}
}

func TestConfirmOrdinaryDeclineDoesNotPersist(t *testing.T) {
	dir := t.TempDir()
	store := filepath.Join(dir, "trusted-folders.json")
	root := filepath.Join(dir, "app")
	var out bytes.Buffer
	code := confirmWorkspaceTrust(&out, workspaceTrustPrompt{
		Root:        root,
		Store:       store,
		Interactive: true,
		In:          strings.NewReader("n\n"),
	})
	if code == 0 {
		t.Fatal("declining trust must refuse to open")
	}
	if folderIsTrusted(loadTrustedFolders(store), root) {
		t.Fatal("declining trust must not persist the folder")
	}
}

func TestConfirmHomeContinueIsSessionOnly(t *testing.T) {
	dir := t.TempDir()
	store := filepath.Join(dir, "trusted-folders.json")
	home := filepath.Join(dir, "home")
	var out bytes.Buffer
	code := confirmWorkspaceTrust(&out, workspaceTrustPrompt{
		Root:        home,
		Home:        home,
		Store:       store,
		Interactive: true,
		In:          strings.NewReader("c\n"),
	})
	if code != 0 {
		t.Fatalf("session-only continue must open, got %d", code)
	}
	if folderIsTrusted(loadTrustedFolders(store), home) {
		t.Fatal("home trust must not persist")
	}
}

func TestConfirmDangerousDefaultExits(t *testing.T) {
	dir := t.TempDir()
	store := filepath.Join(dir, "trusted-folders.json")
	var out bytes.Buffer
	code := confirmWorkspaceTrust(&out, workspaceTrustPrompt{
		Root:        "/",
		Store:       store,
		Interactive: true,
		In:          strings.NewReader("\n"),
	})
	if code == 0 {
		t.Fatal("the default on a dangerous root must refuse to open")
	}
	if folderIsTrusted(loadTrustedFolders(store), "/") {
		t.Fatal("a refused dangerous root must not persist")
	}
}

func TestConfirmHeadlessOrdinarySkipsWithoutPersisting(t *testing.T) {
	dir := t.TempDir()
	store := filepath.Join(dir, "trusted-folders.json")
	root := filepath.Join(dir, "app")
	var out bytes.Buffer
	code := confirmWorkspaceTrust(&out, workspaceTrustPrompt{
		Root:        root,
		Store:       store,
		Interactive: false,
		In:          strings.NewReader(""),
	})
	if code != 0 {
		t.Fatalf("headless ordinary folders must skip rather than hang, got %d", code)
	}
	if folderIsTrusted(loadTrustedFolders(store), root) {
		t.Fatal("a headless skip must not persist trust")
	}
}

func TestConfirmHeadlessDangerousRefuses(t *testing.T) {
	store := filepath.Join(t.TempDir(), "trusted-folders.json")
	var out bytes.Buffer
	code := confirmWorkspaceTrust(&out, workspaceTrustPrompt{
		Root:        "/",
		Store:       store,
		Interactive: false,
		In:          strings.NewReader(""),
	})
	if code == 0 {
		t.Fatal("headless dangerous roots must fail closed")
	}
}

func TestConfirmEmptyRootSkips(t *testing.T) {
	var out bytes.Buffer
	code := confirmWorkspaceTrust(&out, workspaceTrustPrompt{
		Root:        "",
		Interactive: true,
		In:          strings.NewReader(""),
	})
	if code != 0 {
		t.Fatalf("an unscoped terminal must skip the trust gate, got %d", code)
	}
	if out.Len() != 0 {
		t.Fatalf("an unscoped skip must print nothing, got %q", out.String())
	}
}

func TestEnsureWorkspaceTrustUsesBroodCwdRoot(t *testing.T) {
	state := t.TempDir()
	t.Setenv("BROOD_STATE_DIR", state)

	root := t.TempDir()
	nested := filepath.Join(root, "nested")
	if err := os.MkdirAll(nested, 0o755); err != nil {
		t.Fatal(err)
	}
	if output, err := exec.Command("git", "-C", root, "init").CombinedOutput(); err != nil {
		t.Skipf("git unavailable: %v %s", err, output)
	}
	t.Setenv("BROOD_CWD", nested)

	scope, err := detectScope()
	if err != nil {
		t.Fatal(err)
	}
	if scope.Root != normalizePath(root) {
		t.Fatalf("workspace root = %q, want git top %q", scope.Root, normalizePath(root))
	}

	restore := interactiveTerminal
	interactiveTerminal = func() bool { return true }
	t.Cleanup(func() { interactiveTerminal = restore })

	code := ensureWorkspaceTrust(scope, strings.NewReader("y\n"), &bytes.Buffer{})
	if code != 0 {
		t.Fatalf("trusting BROOD_CWD must open, got %d", code)
	}
	if !folderIsTrusted(loadTrustedFolders(trustedFoldersPath()), scope.Root) {
		t.Fatalf("persisted trust must use the resolved root %q", scope.Root)
	}
	if folderIsTrusted(loadTrustedFolders(trustedFoldersPath()), nested) && folderKey(nested) != folderKey(scope.Root) {
		t.Fatal("trust must be keyed by workspace root, not the launch subdirectory")
	}
}

func TestEnsureWorkspaceTrustSkipsUnscoped(t *testing.T) {
	restore := interactiveTerminal
	interactiveTerminal = func() bool { return true }
	t.Cleanup(func() { interactiveTerminal = restore })

	var out bytes.Buffer
	if code := ensureWorkspaceTrust(workspaceScope{}, strings.NewReader(""), &out); code != 0 {
		t.Fatalf("empty scope must skip, got %d", code)
	}
	if out.Len() != 0 {
		t.Fatalf("empty scope must print nothing, got %q", out.String())
	}
}

func TestMalformedTrustStoreIsUntrusted(t *testing.T) {
	store := filepath.Join(t.TempDir(), "trusted-folders.json")
	if err := os.WriteFile(store, []byte("{nope"), 0o600); err != nil {
		t.Fatal(err)
	}
	if folderIsTrusted(loadTrustedFolders(store), "/tmp/project") {
		t.Fatal("a corrupt store must not trust anything")
	}
}
