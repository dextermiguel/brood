package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"unicode"
)

// folderKind is how loudly we should warn before treating a directory as a
// Brood Agent project root. Ordinary project folders can be remembered. Home and
// volume roots must not: launching there makes the entire home or disk the
// agent workspace.
type folderKind int

const (
	folderOrdinary folderKind = iota
	folderHome
	folderVolumeRoot
)

type trustedFoldersFile struct {
	Folders []string `json:"folders"`
}

// ensureWorkspaceTrust is the TUI launch gate that sits after provider setup
// and before the session is usable. It asks once per workspace root and
// records the answer under the install state dir — never in the project.
//
// An empty root (gateway/remote terminals stay unscoped) skips the gate: there
// is no local folder to trust. Headless ordinary folders also skip rather than
// hang; dangerous roots still fail closed.
func ensureWorkspaceTrust(scope workspaceScope, in io.Reader, out io.Writer) int {
	if strings.TrimSpace(scope.Root) == "" {
		return 0
	}
	home, _ := os.UserHomeDir()
	return confirmWorkspaceTrust(out, workspaceTrustPrompt{
		Root:        scope.Root,
		Home:        home,
		Store:       trustedFoldersPath(),
		Interactive: interactiveTerminal(),
		In:          in,
	})
}

type workspaceTrustPrompt struct {
	Root        string
	Home        string
	Store       string
	Interactive bool
	In          io.Reader
}

func confirmWorkspaceTrust(out io.Writer, prompt workspaceTrustPrompt) int {
	root := folderKey(prompt.Root)
	if root == "" {
		return 0
	}
	if folderIsTrusted(loadTrustedFolders(prompt.Store), root) {
		return 0
	}
	kind := classifyWorkspaceRoot(root, prompt.Home)
	if !prompt.Interactive {
		if kind != folderOrdinary {
			fmt.Fprintf(out, "refusing to open %s without a terminal\n", root)
			return 1
		}
		return 0
	}
	in := prompt.In
	if in == nil {
		in = os.Stdin
	}
	switch kind {
	case folderHome, folderVolumeRoot:
		fmt.Fprint(out, dangerousWorkspacePrompt(root, kind))
		answer, err := readTrustAnswer(in)
		if err != nil && answer == "" {
			return 1
		}
		if !isSessionOnlyTrust(answer) {
			return 1
		}
		return 0
	default:
		fmt.Fprint(out, ordinaryWorkspacePrompt(root))
		answer, err := readTrustAnswer(in)
		if err != nil && answer == "" {
			return 1
		}
		if !isAffirmativeTrust(answer) {
			return 1
		}
		if err := saveTrustedFolder(prompt.Store, root, prompt.Home); err != nil {
			fmt.Fprintln(out, "could not remember this folder:", err)
		}
		return 0
	}
}

func ordinaryWorkspacePrompt(root string) string {
	return fmt.Sprintf("Do you trust the files in this folder?\n\n%s\n\nBrood Agent may read, write, or execute files in this directory.\nOnly continue if you trust this folder.\n\nTrust this folder? [Y/n] ", root)
}

func dangerousWorkspacePrompt(root string, kind folderKind) string {
	label := "the filesystem root"
	if kind == folderHome {
		label = "your home directory"
	}
	return fmt.Sprintf("Warning: this folder is %s.\n\n%s\n\nLaunching Brood Agent here treats that entire tree as the project.\nThis is almost never what you want.\n\n[E]xit  [C]ontinue this session only\n", label, root)
}

func readTrustAnswer(in io.Reader) (string, error) {
	line, err := bufio.NewReader(in).ReadString('\n')
	return strings.ToLower(strings.TrimSpace(line)), err
}

func isAffirmativeTrust(answer string) bool {
	return answer == "" || answer == "y" || answer == "yes"
}

func isSessionOnlyTrust(answer string) bool {
	return answer == "c" || answer == "continue" || answer == "s"
}

func classifyWorkspaceRoot(root, home string) folderKind {
	root = folderKey(root)
	if root == "" {
		return folderOrdinary
	}
	if home != "" && sameFolder(root, home) {
		return folderHome
	}
	if isVolumeRoot(root) || isNearRoot(root) {
		return folderVolumeRoot
	}
	return folderOrdinary
}

// folderKey is a comparison spelling that does not require the path to exist.
// detectScope already ran Abs+EvalSymlinks for live launches; tests pass
// synthetic Windows paths that must still classify on a Unix host.
func folderKey(path string) string {
	path = strings.TrimSpace(path)
	if path == "" {
		return ""
	}
	path = strings.ReplaceAll(path, "\\", "/")
	path = strings.TrimRight(path, "/")
	if path == "" {
		return "/"
	}
	return path
}

func sameFolder(a, b string) bool {
	a, b = folderKey(a), folderKey(b)
	if a == b {
		return true
	}
	if runtime.GOOS == "windows" {
		return strings.EqualFold(a, b)
	}
	return false
}

func isDriveLetter(r byte) bool {
	return unicode.IsLetter(rune(r))
}

func isDriveRootKey(path string) bool {
	return len(path) == 2 && path[1] == ':' && isDriveLetter(path[0])
}

func isVolumeRoot(path string) bool {
	key := folderKey(path)
	if key == "" || key == "/" {
		return true
	}
	return isDriveRootKey(key)
}

func isNearRoot(path string) bool {
	key := strings.ToLower(folderKey(path))
	switch key {
	case "/users", "/home", "/volumes", "/mnt":
		return true
	}
	if len(key) >= 4 && key[1] == ':' && isDriveLetter(key[0]) {
		rest := strings.TrimPrefix(key[2:], "/")
		switch rest {
		case "users", "home":
			return true
		}
	}
	return false
}

func trustedFoldersPath() string {
	dir := stateDir()
	if dir == "" {
		return ""
	}
	return filepath.Join(dir, "trusted-folders.json")
}

func loadTrustedFolders(path string) []string {
	if path == "" {
		return nil
	}
	contents, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var file trustedFoldersFile
	if json.Unmarshal(contents, &file) != nil {
		return nil
	}
	folders := make([]string, 0, len(file.Folders))
	for _, folder := range file.Folders {
		if key := folderKey(folder); key != "" {
			folders = append(folders, key)
		}
	}
	return folders
}

func folderIsTrusted(folders []string, root string) bool {
	root = folderKey(root)
	if root == "" {
		return false
	}
	for _, folder := range folders {
		if sameFolder(folder, root) {
			return true
		}
	}
	return false
}

func saveTrustedFolder(path, root, home string) error {
	root = folderKey(root)
	if path == "" || root == "" {
		return fmt.Errorf("missing trust store or folder")
	}
	if classifyWorkspaceRoot(root, home) != folderOrdinary {
		return fmt.Errorf("refusing to persist trust for %s", root)
	}
	folders := loadTrustedFolders(path)
	if folderIsTrusted(folders, root) {
		return nil
	}
	folders = append(folders, root)
	return writeTrustedFolders(path, folders)
}

func writeTrustedFolders(path string, folders []string) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	contents, err := json.MarshalIndent(trustedFoldersFile{Folders: folders}, "", "  ")
	if err != nil {
		return err
	}
	contents = append(contents, '\n')
	temporary, err := os.CreateTemp(dir, ".trusted-folders-*.tmp")
	if err != nil {
		return err
	}
	temporaryPath := temporary.Name()
	defer os.Remove(temporaryPath)
	if err := temporary.Chmod(0o600); err != nil {
		temporary.Close()
		return err
	}
	if _, err := temporary.Write(contents); err != nil {
		temporary.Close()
		return err
	}
	if err := temporary.Sync(); err != nil {
		temporary.Close()
		return err
	}
	if err := temporary.Close(); err != nil {
		return err
	}
	return os.Rename(temporaryPath, path)
}
