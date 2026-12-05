package main

import (
	"bytes"
	"io"

	tea "github.com/charmbracelet/bubbletea"
)

// modifyOtherKeys level 1 reports modified keys (Shift+Enter) without
// rewriting ordinary letters, arrows, or Enter. Level 2 and Kitty keyboard
// change every key encoding and Bubble Tea v1 cannot decode those.
const modifiedKeyboardEnableSequence = "\x1b[>4;1m"
const modifiedKeyboardDisableSequence = "\x1b[>4;0m"

const maxIncompleteEscapeBytes = 128

var shiftedEnterSequences = [][]byte{
	[]byte("\x1b[13;2u"),    // CSI u, if a terminal still emits it
	[]byte("\x1b[27;2;13~"), // xterm modifyOtherKeys
}

// modifiedKeyReader translates Shift+Enter into ESC+CR (alt+enter), which
// the composer already treats as an explicit newline, and buffers incomplete
// trailing escape/CSI/SGR sequences across Read boundaries so Bubble Tea
// never decodes a split mouse or key sequence as ESC + literal runes.
type modifiedKeyReader struct {
	source     io.Reader
	pending    []byte
	incomplete []byte
	err        error
}

// terminalFile captures the interface Bubble Tea expects from TTY input so
// term.IsTerminal and term.MakeRaw succeed.
type terminalFile interface {
	io.ReadWriteCloser
	Fd() uintptr
}

type modifiedKeyFileReader struct {
	*modifiedKeyReader
	file terminalFile
}

func newModifiedKeyReader(source io.Reader) io.Reader {
	reader := &modifiedKeyReader{source: source}
	if file, ok := source.(terminalFile); ok {
		return &modifiedKeyFileReader{modifiedKeyReader: reader, file: file}
	}
	return reader
}

func (r *modifiedKeyFileReader) Fd() uintptr { return r.file.Fd() }

func (r *modifiedKeyFileReader) Write(p []byte) (int, error) {
	return r.file.Write(p)
}

func (r *modifiedKeyFileReader) Close() error {
	return r.file.Close()
}

func (r *modifiedKeyReader) Read(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	for len(r.pending) == 0 && r.err == nil {
		buf := make([]byte, max(256, len(p)))
		n, err := r.source.Read(buf)
		r.err = err

		combined := buf[:n]
		if len(r.incomplete) > 0 {
			combined = append(append([]byte(nil), r.incomplete...), combined...)
			r.incomplete = nil
		}

		if len(combined) == 0 {
			break
		}

		if err == nil {
			if splitIdx := trailingIncompleteEscapeIndex(combined); splitIdx >= 0 {
				tailLen := len(combined) - splitIdx
				if tailLen <= maxIncompleteEscapeBytes {
					r.incomplete = append([]byte(nil), combined[splitIdx:]...)
					combined = combined[:splitIdx]
				}
			}
		}

		if len(combined) > 0 {
			r.pending = translateModifiedKeys(combined)
		} else if n == 0 && err == nil {
			break
		}
	}
	if len(r.pending) > 0 {
		n := min(len(p), len(r.pending))
		if n < len(r.pending) {
			if splitIdx := trailingIncompleteEscapeIndex(r.pending[:n]); splitIdx > 0 {
				n = splitIdx
			}
		}
		copy(p[:n], r.pending[:n])
		r.pending = r.pending[n:]
		return n, nil
	}
	return 0, r.err
}

// trailingIncompleteEscapeIndex returns the byte index of an incomplete
// trailing escape or CSI sequence in data, or -1 if data ends cleanly.
// A standalone 1-byte "\x1b" returns -1 so a user pressing Esc is never delayed.
func trailingIncompleteEscapeIndex(data []byte) int {
	if len(data) == 0 {
		return -1
	}
	if data[len(data)-1] == '\x1b' {
		if len(data) > 1 {
			return len(data) - 1
		}
		return -1
	}
	i := len(data) - 1
	for i >= 0 && data[i] >= 0x20 && data[i] <= 0x3F {
		i--
	}
	if i >= 1 && data[i] == '[' && data[i-1] == '\x1b' {
		return i - 1
	}
	return -1
}

func translateModifiedKeys(input []byte) []byte {
	output := bytes.Clone(input)
	for _, sequence := range shiftedEnterSequences {
		output = bytes.ReplaceAll(output, sequence, []byte{'\x1b', '\r'})
	}
	return output
}

func enableModifiedKeyboardCmd(output io.Writer) tea.Cmd {
	if output == nil {
		return nil
	}
	return func() tea.Msg {
		_, _ = io.WriteString(output, modifiedKeyboardEnableSequence)
		return nil
	}
}
