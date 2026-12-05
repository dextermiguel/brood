package main

import (
	"context"
	"encoding/base64"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"time"

	"github.com/atotto/clipboard"
	tea "github.com/charmbracelet/bubbletea"
)

// clipboardTimeout bounds every clipboard helper subprocess. Helpers are not
// reliably fast: wl-paste/wl-copy block forever against a stale Wayland
// socket (a detached SSH session whose compositor is gone), and the TUI calls
// them from the synchronous update loop, so an unbounded helper freezes the
// whole terminal. A var so tests can shrink the budget.
var clipboardTimeout = 2 * time.Second

// runClipboardCommand runs a clipboard helper with a hard deadline; the
// process is killed when the deadline passes so the caller always returns.
var runClipboardCommand = func(timeout time.Duration, name string, args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	command := exec.CommandContext(ctx, name, args...)
	// Output() leaves Stdin nil, which exec wires to /dev/null: a helper that
	// would otherwise wait on input fails fast instead of blocking.
	return command.Output()
}

// withDeadline runs work in the background and reports whether it finished
// inside the budget. Library calls that own their own subprocess (atotto's
// clipboard) cannot be killed, so a stuck helper is abandoned rather than
// waited on: the UI stays responsive and the orphan exits with the session.
func withDeadline(timeout time.Duration, work func()) bool {
	done := make(chan struct{})
	go func() {
		work()
		close(done)
	}()
	select {
	case <-done:
		return true
	case <-time.After(timeout):
		return false
	}
}

// copyToClipboard writes the text through every route that can plausibly
// reach the user's clipboard, because no single one works everywhere:
//
//   - the native OS clipboard (pbcopy/xclip/wl-copy via atotto) covers the
//     common local case, including Apple Terminal which ignores OSC 52;
//   - the tmux paste buffer covers copy inside tmux sessions;
//   - OSC 52 covers SSH and containers, where only the terminal itself can
//     bridge back to the local machine (iTerm2 requires enabling
//     "Applications in terminal may access clipboard"; Apple Terminal
//     drops it).
//
// Routes fail independently, silently, and on a deadline: emitting OSC 52
// costs nothing even when unsupported, a missing native clipboard helper
// (headless Linux without xclip) must not break the others, and a hung
// helper must not stall the caller.
func copyToClipboardCmd(text string) tea.Cmd {
	return func() tea.Msg {
		copyToClipboard(text)
		return nil
	}
}

func copyToClipboard(text string) {
	withDeadline(clipboardTimeout, func() { _ = clipboard.WriteAll(text) })

	if os.Getenv("TMUX") != "" {
		withDeadline(clipboardTimeout, func() {
			command := exec.Command("tmux", "load-buffer", "-w", "-")
			command.Stdin = strings.NewReader(text)
			_ = command.Run()
		})
	}

	// Stderr shares the terminal with the renderer's stdout but is written
	// outside a frame, which terminals tolerate for control sequences.
	fmt.Fprintf(os.Stderr, "\x1b]52;c;%s\x07", base64.StdEncoding.EncodeToString([]byte(text)))
}

// clipboardTextReader is the raw OS clipboard text read, injectable so tests
// can exercise the deadline without a host clipboard.
var clipboardTextReader = clipboard.ReadAll

// boundedClipboardText reads clipboard text without ever blocking the update
// loop: a helper that hangs is reported as "no clipboard text" instead.
func boundedClipboardText() (string, error) {
	var (
		text string
		err  error
	)
	if !withDeadline(clipboardTimeout, func() { text, err = clipboardTextReader() }) {
		return "", fmt.Errorf("clipboard read timed out after %s", clipboardTimeout)
	}
	return text, err
}
