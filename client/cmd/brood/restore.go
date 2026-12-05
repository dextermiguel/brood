package main

import (
	"io"
	"os"

	"golang.org/x/term"
)

// emulatorResetSequence disables every mode the TUI (or Bubble Tea) may have
// turned on. Sequences are no-ops on terminals that never enabled them; they
// must still be sent, because a missed disable leaves the shell in a broken
// state — mouse clicks echo CSI, keys stop working, the cursor stays hidden.
//
// This is the same belt-and-suspenders teardown Claude Code and other full-
// screen CLIs use: do not rely on the TUI library's shutdown alone.
func emulatorResetSequence() string {
	// Only undo modes configured by Bubble Tea for this program. Resetting
	// unrelated keyboard or emulator modes can corrupt a parent terminal app.
	return "" +
		"\x1b[?1002l" + // cell-motion mouse (WithMouseCellMotion)
		"\x1b[?1006l" + // SGR mouse companion
		"\x1b[?2004l" + // bracketed paste
		"\x1b[?25h" + // show cursor
		"\x1b[?1049l" + // leave alt screen
		"\x1b[0m" + // reset SGR
		modifiedKeyboardDisableSequence + // xterm modifyOtherKeys off
		"\r"
}

type ttySnapshot struct {
	inFD, outFD int
	in, out     *term.State
}

// snapshotTTY captures cooked termios before the TUI takes the emulator,
// so we can put it back even if Bubble Tea's own restore is incomplete.
func snapshotTTY() ttySnapshot {
	snap := ttySnapshot{inFD: int(os.Stdin.Fd()), outFD: int(os.Stdout.Fd())}
	if term.IsTerminal(snap.inFD) {
		snap.in, _ = term.GetState(snap.inFD)
	}
	if term.IsTerminal(snap.outFD) {
		snap.out, _ = term.GetState(snap.outFD)
	}
	return snap
}

func (s ttySnapshot) restore() {
	if s.in != nil {
		_ = term.Restore(s.inFD, s.in)
	}
	if s.out != nil {
		_ = term.Restore(s.outFD, s.out)
	}
}

// restoreEmulator writes the mode-disable sequences to w. Call it after
// tea.Run returns (or fails) and before printing anything the user should
// read on the main buffer.
func restoreEmulator(w io.Writer) {
	if w == nil {
		return
	}
	_, _ = io.WriteString(w, emulatorResetSequence())
	if syncer, ok := w.(interface{ Sync() error }); ok {
		_ = syncer.Sync()
	}
}

// writeCloseCard tears the emulator down, then prints the running-agent
// summary so the user lands in a usable shell, not leftover TUI chrome.
func writeCloseCard(w io.Writer, summary string) {
	restoreEmulator(w)
	if w == nil {
		return
	}
	_, _ = io.WriteString(w, summary)
}
