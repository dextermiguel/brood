package main

import (
	"bytes"
	"io"
	"strings"
	"testing"
	"time"

	tea "github.com/charmbracelet/bubbletea"
)

type decodedKeyProbe struct {
	key string
}

func (m decodedKeyProbe) Init() tea.Cmd { return nil }
func (m decodedKeyProbe) View() string  { return "" }
func (m decodedKeyProbe) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	if key, ok := msg.(tea.KeyMsg); ok {
		m.key = key.String()
		return m, tea.Quit
	}
	return m, nil
}

func TestModifiedKeyReaderDecodesShiftEnter(t *testing.T) {
	for _, raw := range []string{"\x1b[13;2u", "\x1b[27;2;13~"} {
		t.Run(raw, func(t *testing.T) {
			input := newModifiedKeyReader(strings.NewReader(raw))
			final, err := tea.NewProgram(decodedKeyProbe{}, tea.WithInput(input), tea.WithoutRenderer()).Run()
			if err != nil {
				t.Fatal(err)
			}
			if key := final.(decodedKeyProbe).key; key != "alt+enter" {
				t.Fatalf("decoded key = %q, want alt+enter", key)
			}
		})
	}
}

type mockTerminalFile struct {
	r      io.Reader
	w      bytes.Buffer
	closed bool
}

func (m *mockTerminalFile) Read(p []byte) (int, error) {
	return m.r.Read(p)
}

func (m *mockTerminalFile) Write(p []byte) (int, error) {
	return m.w.Write(p)
}

func (m *mockTerminalFile) Fd() uintptr { return 123 }
func (m *mockTerminalFile) Close() error {
	m.closed = true
	return nil
}

func TestModifiedKeyReaderPreservesTerminalFileInterface(t *testing.T) {
	mock := &mockTerminalFile{r: strings.NewReader("hello")}
	reader := newModifiedKeyReader(mock)
	tf, ok := reader.(terminalFile)
	if !ok {
		t.Fatal("modifiedKeyReader must satisfy terminalFile (io.ReadWriteCloser + Fd) when wrapped around a terminal file")
	}
	if tf.Fd() != 123 {
		t.Fatalf("Fd() = %d, want 123", tf.Fd())
	}
	n, err := tf.Write([]byte("test"))
	if err != nil || n != 4 {
		t.Fatalf("Write() = (%d, %v), want (4, nil)", n, err)
	}
	if err := tf.Close(); err != nil || !mock.closed {
		t.Fatalf("Close() failed or mock was not closed")
	}
}

func TestModifiedKeyReaderPreservesOrdinaryInput(t *testing.T) {
	input := []byte("ordinary text\r\x1b[A")
	got, err := io.ReadAll(newModifiedKeyReader(bytes.NewReader(input)))
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, input) {
		t.Fatalf("ordinary input changed: got %q want %q", got, input)
	}
}

func TestEnableModifiedKeyboardCmdRequestsLevelOneOnly(t *testing.T) {
	var output bytes.Buffer
	cmd := enableModifiedKeyboardCmd(&output)
	if cmd == nil {
		t.Fatal("missing keyboard enable command")
	}
	if msg := cmd(); msg != nil {
		t.Fatalf("enable command returned %T, want nil", msg)
	}
	if got := output.String(); got != modifiedKeyboardEnableSequence ||
		!strings.Contains(got, "\x1b[>4;1m") ||
		strings.Contains(got, "\x1b[>4;2m") ||
		strings.Contains(got, "\x1b[>1u") {
		t.Fatalf("enable sequence = %q", got)
	}
}

type chunkedReader struct {
	chunks [][]byte
}

func (c *chunkedReader) Read(p []byte) (int, error) {
	if len(c.chunks) == 0 {
		return 0, io.EOF
	}
	chunk := c.chunks[0]
	c.chunks = c.chunks[1:]
	n := copy(p, chunk)
	if n < len(chunk) {
		c.chunks = append([][]byte{chunk[n:]}, c.chunks...)
	}
	return n, nil
}

type decodedMsgProbe struct {
	msgs []tea.Msg
	stop int
}

func (m decodedMsgProbe) Init() tea.Cmd { return nil }
func (m decodedMsgProbe) View() string  { return "" }
func (m decodedMsgProbe) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg.(type) {
	case tea.KeyMsg, tea.MouseMsg:
		m.msgs = append(m.msgs, msg)
		if m.stop > 0 && len(m.msgs) >= m.stop {
			return m, tea.Quit
		}
	}
	return m, nil
}

func TestModifiedKeyReaderReassemblesSplitSGRMouseSequences(t *testing.T) {
	cases := []struct {
		name   string
		chunks [][]byte
		want   int
	}{
		{
			name:   "trailing esc split between two SGR events",
			chunks: [][]byte{[]byte("\x1b[<65;33;61M\x1b"), []byte("[<65;33;61M")},
			want:   2,
		},
		{
			name:   "split mid-CSI parameters",
			chunks: [][]byte{[]byte("\x1b[<65;"), []byte("33;61M")},
			want:   1,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			input := newModifiedKeyReader(&chunkedReader{chunks: tc.chunks})
			final, err := tea.NewProgram(
				decodedMsgProbe{stop: tc.want},
				tea.WithInput(input),
				tea.WithMouseCellMotion(),
				tea.WithoutRenderer(),
			).Run()
			if err != nil {
				t.Fatal(err)
			}
			msgs := final.(decodedMsgProbe).msgs
			if len(msgs) != tc.want {
				t.Fatalf("got %d msgs (%#v), want %d", len(msgs), msgs, tc.want)
			}
			for i, msg := range msgs {
				mouse, ok := msg.(tea.MouseMsg)
				if !ok {
					t.Fatalf("msg[%d] = %T (%#v), want tea.MouseMsg (raw runes leaked!)", i, msg, msg)
				}
				if mouse.Button != tea.MouseButtonWheelDown {
					t.Fatalf("msg[%d].Button = %v, want MouseButtonWheelDown", i, mouse.Button)
				}
			}
		})
	}
}

func TestModifiedKeyReaderNeverSplitsCSIAcrossSmallCallerBuffer(t *testing.T) {
	reader := newModifiedKeyReader(strings.NewReader("\x1b[<65;33;61M\x1b[<65;33;61M"))
	buf := make([]byte, 16)

	n1, err1 := reader.Read(buf)
	if err1 != nil {
		t.Fatalf("first Read err = %v", err1)
	}
	if got := string(buf[:n1]); got != "\x1b[<65;33;61M" {
		t.Fatalf("first Read = %q, want intact first SGR sequence", got)
	}

	n2, err2 := reader.Read(buf)
	if err2 != nil {
		t.Fatalf("second Read err = %v", err2)
	}
	if got := string(buf[:n2]); got != "\x1b[<65;33;61M" {
		t.Fatalf("second Read = %q, want intact second SGR sequence", got)
	}
}

type blockingAfterFirstReader struct {
	first []byte
	used  bool
	block chan struct{}
}

func (b *blockingAfterFirstReader) Read(p []byte) (int, error) {
	if !b.used {
		b.used = true
		n := copy(p, b.first)
		return n, nil
	}
	<-b.block
	return 0, io.EOF
}

func TestModifiedKeyReaderReturnsStandaloneEscImmediately(t *testing.T) {
	src := &blockingAfterFirstReader{
		first: []byte{'\x1b'},
		block: make(chan struct{}),
	}
	defer close(src.block)

	reader := newModifiedKeyReader(src)
	done := make(chan []byte, 1)
	go func() {
		buf := make([]byte, 16)
		n, _ := reader.Read(buf)
		done <- buf[:n]
	}()

	select {
	case got := <-done:
		if !bytes.Equal(got, []byte{'\x1b'}) {
			t.Fatalf("standalone Esc read = %q, want \\x1b", got)
		}
	case <-time.After(200 * time.Millisecond):
		t.Fatal("standalone Esc read blocked waiting for another byte")
	}
}

func TestModifiedKeyReaderDecodesSplitShiftEnter(t *testing.T) {
	cases := [][][]byte{
		{[]byte("\x1b[13;"), []byte("2u")},
		{[]byte("\x1b[27;2;13"), []byte("~")},
		{[]byte("\x1b["), []byte("13;2u")},
	}
	for _, chunks := range cases {
		input := newModifiedKeyReader(&chunkedReader{chunks: chunks})
		final, err := tea.NewProgram(decodedKeyProbe{}, tea.WithInput(input), tea.WithoutRenderer()).Run()
		if err != nil {
			t.Fatal(err)
		}
		if key := final.(decodedKeyProbe).key; key != "alt+enter" {
			t.Fatalf("split Shift+Enter %q decoded key = %q, want alt+enter", chunks, key)
		}
	}
}

func TestLeakedSGRMouseRunesDoNotEnterComposer(t *testing.T) {
	m := scrollableModel()
	bottomOffset := m.conversation.YOffset

	// Leaked wheel-up fragments should scroll up and leave composer empty.
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("[<64;33;61M[<64;33;61M")})
	got := updated.(model)
	if got.composer.Value() != "" {
		t.Fatalf("leaked SGR runes entered composer: %q", got.composer.Value())
	}
	if got.conversation.YOffset >= bottomOffset {
		t.Fatalf("expected wheel-up SGR guard to scroll transcript up (offset=%d, bottom=%d)", got.conversation.YOffset, bottomOffset)
	}

	// Leaked non-wheel SGR fragment should also be swallowed cleanly.
	updated2, _ := got.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune("[<0;12;34M")})
	got2 := updated2.(model)
	if got2.composer.Value() != "" {
		t.Fatalf("non-wheel SGR runes entered composer: %q", got2.composer.Value())
	}
}
